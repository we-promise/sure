require "test_helper"

class IbkrAccount::ListingExchangeTest < ActiveSupport::TestCase
  class Resolver
    include IbkrAccount::DataHelpers

    public :resolve_security, :listing_exchange_mic

    def initialize(ibkr_account = nil)
      @ibkr_account = ibkr_account
    end
  end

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
    @resolver = Resolver.new(@ibkr_account)
  end

  test "maps IBKR listing exchange codes to MICs" do
    assert_equal "XNAS", @resolver.listing_exchange_mic(listing_exchange: "NASDAQ")
    assert_equal "ARCX", @resolver.listing_exchange_mic(listing_exchange: "ARCA")
    assert_equal "XASE", @resolver.listing_exchange_mic(listing_exchange: "AMEX")
    assert_equal "XAMS", @resolver.listing_exchange_mic(listing_exchange: " aeb ")
    assert_equal "XTKS", @resolver.listing_exchange_mic(listing_exchange: "TSEJ")
    assert_equal "XTSE", @resolver.listing_exchange_mic(listing_exchange: "TSE")
    assert_nil @resolver.listing_exchange_mic(listing_exchange: "SMART")
    assert_nil @resolver.listing_exchange_mic(listing_exchange: "")
    assert_nil @resolver.listing_exchange_mic({})
  end

  test "every mapped MIC is a known exchange" do
    IbkrAccount::DataHelpers::LISTING_EXCHANGE_MICS.each_value do |mic|
      assert Security::EXCHANGES.key?(mic), "#{mic} is not in config/exchanges.yml"
    end
  end

  test "creates a security on the listing's exchange" do
    security = @resolver.resolve_security(row("ADSK", "NASDAQ"))

    assert_equal "ADSK", security.ticker
    assert_equal "XNAS", security.exchange_operating_mic
  end

  test "a trade's execution exchange is not taken for the listing" do
    security = @resolver.resolve_security(row("ADSK", nil).merge("exchange" => "NASDAQ"))

    assert_nil security.exchange_operating_mic
  end

  test "an unknown listing code resolves as a row without one" do
    security = @resolver.resolve_security(row("ADSK", "NOWHERE"))

    assert_nil security.exchange_operating_mic
  end

  test "uses the row on the listing's exchange that another import created" do
    Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")

    assert_equal listed, @resolver.resolve_security(row("ADSK", "NASDAQ"))
    assert_equal 2, Security.where(ticker: "ADSK").count
  end

  test "a query that starts reporting the listing keeps the position on its row" do
    process_holdings(position("ADSK", "265681", nil))
    security = @account.holdings.sole.security
    assert_nil security.exchange_operating_mic

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal 1, Security.where(ticker: "ADSK").count
    assert_equal "XNAS", security.reload.exchange_operating_mic
    assert_equal [ security.id ], @account.holdings.distinct.pluck(:security_id)
  end

  test "a row without an exchange that the account does not use is left alone" do
    unused = Security.create!(ticker: "ADSK", name: "ADSK")

    security = @resolver.resolve_security(row("ADSK", "NASDAQ"))

    assert_not_equal unused, security
    assert_equal "XNAS", security.exchange_operating_mic
    assert_nil unused.reload.exchange_operating_mic
  end

  test "a row without an exchange that another account also uses is left alone" do
    process_holdings(position("ASML", "117902840", nil))
    shared = Security.find_by!(ticker: "ASML")
    other_account = families(:dylan_family).accounts.create!(
      name: "Other brokerage", balance: 0, currency: "USD", accountable: Investment.new(subtype: "brokerage")
    )
    other_account.holdings.create!(security: shared, date: Date.new(2026, 5, 7), qty: 1, price: 1, amount: 1, currency: "USD")

    security = @resolver.resolve_security(row("ASML", "AEB"))

    assert_not_equal shared, security
    assert_equal "XAMS", security.exchange_operating_mic
    assert_nil shared.reload.exchange_operating_mic
  end

  test "a row given another exchange while it was being adopted keeps that exchange" do
    process_holdings(position("ADSK", "265681", nil))
    security = Security.find_by!(ticker: "ADSK")
    during_adoption { Security.where(id: security.id).update_all(exchange_operating_mic: "XFRA") }

    resolved = @resolver.resolve_security(row("ADSK", "NASDAQ"))

    assert_equal "XFRA", security.reload.exchange_operating_mic
    assert_not_equal security, resolved
    assert_equal "XNAS", resolved.exchange_operating_mic
  end

  test "a row held in two currencies is not adopted once one listing leaves the report" do
    process_holdings(
      position("ASML", "117902840", nil, currency: "EUR"),
      position("ASML", "4652", nil, currency: "USD")
    )
    shared = Security.find_by!(ticker: "ASML")

    process_holdings(position("ASML", "117902840", "AEB", currency: "EUR"))

    assert_nil shared.reload.exchange_operating_mic
    assert Security.exists?(ticker: "ASML", exchange_operating_mic: "XAMS")
  end

  test "a row IBKR traded in another currency is not adopted" do
    process_holdings(position("ASML", "117902840", nil, currency: "EUR"))
    security = Security.find_by!(ticker: "ASML")
    @account.entries.create!(
      date: Date.new(2026, 3, 2), amount: 700, currency: "USD", name: "Buy 1 ASML",
      source: "ibkr", external_id: "ibkr_trade_4652",
      entryable: Trade.new(security: security, qty: 1, price: 700, currency: "USD")
    )

    process_holdings(position("ASML", "117902840", "AEB", currency: "EUR"))

    assert_nil security.reload.exchange_operating_mic
    assert Security.exists?(ticker: "ASML", exchange_operating_mic: "XAMS")
  end

  test "a trade's own currency counts, not one its entry was edited to" do
    process_holdings(position("ASML", "117902840", nil, currency: "EUR"))
    security = Security.find_by!(ticker: "ASML")
    @account.entries.create!(
      date: Date.new(2026, 3, 2), amount: 700, currency: "USD", name: "Buy 1 ASML",
      source: "ibkr", external_id: "ibkr_trade_1",
      entryable: Trade.new(security: security, qty: 1, price: 700, currency: "EUR")
    )

    process_holdings(position("ASML", "117902840", "AEB", currency: "EUR"))

    assert_equal "XAMS", security.reload.exchange_operating_mic
  end

  test "calculated holdings in the account's currency do not block adoption" do
    process_holdings(position("ASML", "117902840", nil, currency: "EUR"))
    security = Security.find_by!(ticker: "ASML")
    @account.holdings.create!(security: security, date: Date.new(2026, 5, 7), qty: 10, price: 250, amount: 2500, currency: "USD")

    process_holdings(position("ASML", "117902840", "AEB", currency: "EUR"))

    assert_equal "XAMS", security.reload.exchange_operating_mic
    assert_equal 1, Security.where(ticker: "ASML").count
  end

  test "a row another account starts using before the lock is not adopted" do
    process_holdings(position("ADSK", "265681", nil))
    security = Security.find_by!(ticker: "ADSK")
    other_account = families(:dylan_family).accounts.create!(
      name: "Other brokerage", balance: 0, currency: "USD", accountable: Investment.new(subtype: "brokerage")
    )
    during_adoption do
      other_account.holdings.find_or_create_by!(security: security, date: Date.new(2026, 5, 7), currency: "USD") do |holding|
        holding.assign_attributes(qty: 1, price: 1, amount: 1)
      end
    end

    resolved = @resolver.resolve_security(row("ADSK", "NASDAQ"))

    assert_nil security.reload.exchange_operating_mic
    assert_not_equal security, resolved
  end

  test "a row another provider in the same account uses is left alone" do
    process_holdings(position("ADSK", "265681", nil))
    security = Security.find_by!(ticker: "ADSK")
    other_provider = AccountProvider.new(account: @account, provider_type: "SnaptradeAccount", provider_id: SecureRandom.uuid)
    other_provider.save!(validate: false)
    @account.holdings.create!(
      security: security, account_provider_id: other_provider.id,
      date: Date.new(2026, 5, 6), qty: 1, price: 1, amount: 1, currency: "USD"
    )

    resolved = @resolver.resolve_security(row("ADSK", "NASDAQ"))

    assert_nil security.reload.exchange_operating_mic
    assert_equal "XNAS", resolved.exchange_operating_mic
  end

  test "a row with a manual trade on it is left alone" do
    process_holdings(position("ADSK", "265681", nil))
    security = Security.find_by!(ticker: "ADSK")
    @account.entries.create!(
      date: Date.new(2026, 3, 2), amount: 300, currency: "USD", name: "Buy 1 ADSK",
      entryable: Trade.new(security: security, qty: 1, price: 300, currency: "USD")
    )

    resolved = @resolver.resolve_security(row("ADSK", "NASDAQ"))

    assert_nil security.reload.exchange_operating_mic
    assert_equal "XNAS", resolved.exchange_operating_mic
  end

  test "a listing split off a row with a manual trade takes this connection's history" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    manual_trade = @account.entries.create!(
      date: Date.new(2026, 3, 3), amount: 300, currency: "USD", name: "Buy 1 ADSK",
      entryable: Trade.new(security: old_row, qty: 1, price: 300, currency: "USD")
    )
    lot = @account.holding_lots.create!(security: old_row, source_entry_id: ibkr_trade.id, qty: 1, currency: "USD", manual_total_cost: 290)
    earlier = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    process_holdings(position("ADSK", "265681", "NASDAQ"))
    listed = Security.find_by!(ticker: "ADSK", exchange_operating_mic: "XNAS")

    assert_nil old_row.reload.exchange_operating_mic
    assert_equal listed, ibkr_trade.reload.trade.security
    assert_equal old_row, manual_trade.reload.trade.security
    assert_equal listed, lot.reload.security
    assert_equal listed, earlier.reload.security
    assert_equal [ listed.id ], @account.holdings.where.not(account_provider_id: nil).distinct.pluck(:security_id)
  end

  test "a holding the listed row already has for the date is kept over the moved one" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    @account.entries.create!(
      date: Date.new(2026, 3, 3), amount: 300, currency: "USD", name: "Buy 1 ADSK",
      entryable: Trade.new(security: old_row, qty: 1, price: 300, currency: "USD")
    )
    stale = ibkr_holding_on(old_row, Date.new(2026, 5, 8))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    kept = ibkr_holding_on(listed, Date.new(2026, 5, 8), conid: nil)

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_not Holding.exists?(stale.id)
    assert_equal listed, kept.reload.security
  end

  test "of two IBKR snapshots for the date the listed row's is kept" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    manual_trade_on(old_row)
    earlier = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    kept = ibkr_holding_on(listed, Date.new(2026, 5, 7), conid: nil)
    kept.update_columns(updated_at: 2.days.ago)

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_not Holding.exists?(earlier.id)
    assert_equal listed, kept.reload.security
  end

  test "a cost basis the user entered on a dropped snapshot is carried to the listed row's" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    manual_trade_on(old_row)
    entered = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    entered.update_columns(cost_basis: 250, cost_basis_source: "manual", cost_basis_locked: true)
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    kept = ibkr_holding_on(listed, Date.new(2026, 5, 7), conid: nil)

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_not Holding.exists?(entered.id)
    kept.reload
    assert kept.cost_basis_locked?
    assert_equal 250, kept.cost_basis
    assert_equal "manual", kept.cost_basis_source
  end

  test "a locked calculated holding on the listed row is kept and the date still imports" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    manual_trade_on(old_row)
    held = ibkr_holding_on(old_row, Date.new(2026, 5, 8))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    locked = @account.holdings.create!(
      security: listed, date: Date.new(2026, 5, 8), qty: 1, price: 1, amount: 1, currency: "USD",
      cost_basis: 250, cost_basis_source: "manual", cost_basis_locked: true
    )

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_not Holding.exists?(held.id)
    locked.reload
    assert_equal listed, locked.security
    assert_equal [ 10, 230, 2300 ], [ locked.qty, locked.price, locked.amount ]
    assert locked.cost_basis_locked?
    assert_equal [ 250, "manual" ], [ locked.cost_basis, locked.cost_basis_source ]
    assert_equal @ibkr_account.account_provider.id, locked.account_provider_id
    assert_equal "ibkr_U1234567_265681_2026-05-08_USD", locked.external_id
    assert_equal 1, @account.holdings.where(date: Date.new(2026, 5, 8)).count
  end

  test "a locked calculated holding on the listed row takes the snapshot of a date no report repeats" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    manual_trade_on(old_row)
    held = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    held.update_columns(qty: 3, price: 200, amount: 600, cost_basis: 180, cost_basis_source: "provider")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    remapped = @account.holdings.create!(
      security: listed, date: Date.new(2026, 5, 7), qty: 1, price: 1, amount: 1, currency: "USD", security_locked: true
    )

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_not Holding.exists?(held.id)
    remapped.reload
    assert_equal [ 3, 200, 600 ], [ remapped.qty, remapped.price, remapped.amount ]
    assert remapped.security_locked?
    assert_equal [ 180, "provider" ], [ remapped.cost_basis, remapped.cost_basis_source ]
    assert_equal @ibkr_account.account_provider.id, remapped.account_provider_id
    assert_equal "ibkr_U1234567_265681_2026-05-07_USD", remapped.external_id
  end

  test "a moved holding facing another provider's snapshot stays where it is" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    manual_trade_on(old_row)
    held = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider = AccountProvider.new(account: @account, provider_type: "SnaptradeAccount", provider_id: SecureRandom.uuid)
    other_provider.save!(validate: false)
    other = @account.holdings.create!(
      security: listed, account_provider_id: other_provider.id,
      date: Date.new(2026, 5, 7), qty: 1, price: 1, amount: 1, currency: "USD"
    )

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal old_row, held.reload.security
    assert_equal listed, other.reload.security
  end

  test "a moved snapshot replaces a calculated holding on the listed row" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    manual_trade_on(old_row)
    held = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    calculated = @account.holdings.create!(security: listed, date: Date.new(2026, 5, 7), qty: 1, price: 1, amount: 1, currency: "USD")

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal listed, held.reload.security
    assert_not Holding.exists?(calculated.id)
  end

  test "a dividend takes its contract's listing from the trades when the positions leave it out" do
    @ibkr_account.update!(raw_holdings_payload: [ position("ASML", "117902840", nil, currency: "EUR") ])

    process_activities(
      trades: [ trade_row("ASML", "117902840", "1", currency: "EUR", listing_exchange: "AEB") ],
      cash_transactions: [ dividend_row("117902840", currency: "EUR") ]
    )

    assert_equal "XAMS", Security.find(dividend_security_id).exchange_operating_mic
  end

  test "each listing takes the history in its own currency" do
    old_row = Security.create!(ticker: "ASML", name: "ASML")
    eur_trade = ibkr_trade_on(old_row, "ibkr_trade_eur", currency: "EUR")
    usd_trade = ibkr_trade_on(old_row, "ibkr_trade_usd", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "EUR", conid: "117902840")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "USD", conid: "4652")

    process_holdings(
      position("ASML", "117902840", "AEB", currency: "EUR"),
      position("ASML", "4652", "NASDAQ", currency: "USD")
    )

    assert_equal "XAMS", eur_trade.reload.trade.security.exchange_operating_mic
    assert_equal "XNAS", usd_trade.reload.trade.security.exchange_operating_mic
    assert_nil old_row.reload.exchange_operating_mic
  end

  test "history stays when two listings in the report share its currency" do
    old_row = Security.create!(ticker: "SAP", name: "SAP")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "EUR")
    earlier = ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "EUR", conid: "14204")

    process_holdings(
      position("SAP", "14204", "IBIS", currency: "EUR"),
      position("SAP", "14205", "FWB", currency: "EUR")
    )

    assert_equal old_row, trade.reload.trade.security
    assert_equal old_row, earlier.reload.security
  end

  test "another account's trades and calculated holdings stay on the old row" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    own = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    calculated = @account.holdings.create!(security: old_row, date: Date.new(2026, 5, 6), qty: 1, price: 1, amount: 1, currency: "USD")
    other_account = families(:dylan_family).accounts.create!(
      name: "Other brokerage", balance: 0, currency: "USD", accountable: Investment.new(subtype: "brokerage")
    )
    other = other_account.entries.create!(
      date: Date.new(2026, 3, 2), amount: 300, currency: "USD", name: "Buy 1 ADSK", source: "ibkr", external_id: "ibkr_trade_1",
      entryable: Trade.new(security: old_row, qty: 1, price: 300, currency: "USD")
    )

    listed = @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal listed, own.reload.trade.security
    assert_equal old_row, other.reload.trade.security
    assert_equal listed, calculated.reload.security
  end

  test "calculated holdings stay while the account still trades the old row" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    @account.entries.create!(
      date: Date.new(2026, 3, 3), amount: 300, currency: "USD", name: "Buy 1 ADSK",
      entryable: Trade.new(security: old_row, qty: 1, price: 300, currency: "USD")
    )
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    calculated = @account.holdings.create!(security: old_row, date: Date.new(2026, 5, 6), qty: 2, price: 1, amount: 2, currency: "USD")

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal old_row, calculated.reload.security
  end

  test "a row IBKR held for another contract is not adopted" do
    old_row = Security.create!(ticker: "SAP", name: "SAP")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "EUR", conid: "14205")

    process_holdings(position("SAP", "14204", "IBIS", currency: "EUR"))

    assert_nil old_row.reload.exchange_operating_mic
  end

  test "a row the user remapped a holding onto is not adopted" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    target = Security.create!(ticker: "TGT", name: "Target")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7)).update_columns(provider_security_id: target.id, security_locked: true)

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_nil old_row.reload.exchange_operating_mic
  end

  test "a report row without a listing stays on its own contract's row" do
    xams = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XAMS")
    xnas = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XNAS")
    ibkr_holding_on(xams, Date.new(2026, 5, 6), currency: "EUR", conid: "117902840")
    ibkr_holding_on(xnas, Date.new(2026, 5, 7), currency: "USD", conid: "4652")

    assert_equal xams, @resolver.resolve_security(listed_row("ASML", nil, "117902840", currency: "EUR"))
    assert_equal xnas, @resolver.resolve_security(listed_row("ASML", nil, "4652"))
  end

  test "each contract of a listing has its own history checked" do
    old_row = Security.create!(ticker: "SAP", name: "SAP")
    manual_trade_on(old_row, currency: "EUR")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "EUR")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "EUR", conid: "14206")

    process_holdings(
      position("SAP", "14204", "IBIS", currency: "EUR"),
      position("SAP", "14206", "IBIS2", currency: "EUR")
    )

    assert_equal "XETR", trade.reload.trade.security.exchange_operating_mic
  end

  test "a snapshot kept on its old row beside another provider's is refreshed there" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    manual_trade_on(old_row)
    kept = ibkr_holding_on(old_row, Date.new(2026, 5, 8))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider = AccountProvider.new(account: @account, provider_type: "SnaptradeAccount", provider_id: SecureRandom.uuid)
    other_provider.save!(validate: false)
    @account.holdings.create!(
      security: listed, account_provider_id: other_provider.id,
      date: Date.new(2026, 5, 8), qty: 1, price: 1, amount: 1, currency: "USD"
    )

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    kept.reload
    assert_equal old_row, kept.security
    assert_equal 10, kept.qty
  end

  test "a row IBKR traded only in another currency is not adopted" do
    old_row = Security.create!(ticker: "ASML", name: "ASML")
    ibkr_trade_on(old_row, "ibkr_trade_usd", currency: "USD")

    process_holdings(position("ASML", "117902840", "AEB", currency: "EUR"))

    assert_nil old_row.reload.exchange_operating_mic
  end

  test "a trade a report repeats without its listing stays on its security" do
    xams = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XAMS")
    xnas = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XNAS")
    replayed = ibkr_trade_on(xams, "ibkr_trade_9", currency: "EUR")
    relisted = ibkr_trade_on(xams, "ibkr_trade_10", currency: "USD")
    ibkr_holding_on(xnas, Date.new(2026, 5, 7), conid: "4652")

    result = process_activities(trades: [
      trade_row("ASML", "117902840", "9", currency: "EUR"),
      trade_row("ASML", "4652", "10", listing_exchange: "NASDAQ")
    ])

    assert_equal 2, result[:trades]
    assert_empty result[:failed_rows]
    assert_equal "XAMS", replayed.reload.trade.security.exchange_operating_mic
    assert_equal "XNAS", relisted.reload.trade.security.exchange_operating_mic
  end

  test "a trade the import rejects moves no history" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")

    process_activities(trades: [ trade_row("ADSK", "265681", "2", listing_exchange: "NASDAQ").merge("quantity" => "-") ])

    assert_equal old_row, trade.reload.trade.security
  end

  test "a trade the import rejects on saving moves no history" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")

    result = process_activities(trades: [ trade_row("ADSK", "265681", "2", listing_exchange: "NASDAQ").merge("trade_date" => "1800-01-01") ])

    assert_equal [ "trade 2" ], result[:failed_rows]
    assert_equal old_row, trade.reload.trade.security
  end

  test "a dividend the import rejects moves no history" do
    old_row = Security.create!(ticker: "ASML", name: "ASML")
    trade = ibkr_trade_on(old_row, "ibkr_trade_eur", currency: "EUR")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "EUR", conid: "117902840")
    Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XAMS")
    @ibkr_account.update!(raw_holdings_payload: [ position("ASML", "117902840", "AEB", currency: "EUR") ])

    result = process_activities(cash_transactions: [ dividend_row("117902840", currency: "EUR").merge("report_date" => "1800-01-01") ])

    assert_equal [ "cash 4002" ], result[:failed_rows]
    assert_equal old_row, trade.reload.trade.security
  end

  test "a dividend follows the replayed trade past a position without its listing" do
    xams = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XAMS")
    xnas = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XNAS")
    ibkr_trade_on(xams, "ibkr_trade_9", currency: "EUR")
    ibkr_holding_on(xnas, Date.new(2026, 5, 7), conid: "4652")
    @ibkr_account.update!(raw_holdings_payload: [ position("ASML", "117902840", nil, currency: "EUR") ])

    process_activities(
      trades: [ trade_row("ASML", "117902840", "9", currency: "EUR") ],
      cash_transactions: [ dividend_row("117902840", currency: "EUR") ]
    )

    assert_equal xams.id, dividend_security_id
  end

  test "history stays when the listing holds another contract's snapshot that day" do
    old_row = Security.create!(ticker: "SAP", name: "SAP")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "EUR")
    moved = ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "EUR", conid: "14204")
    moved.update_columns(cost_basis: 5, cost_basis_source: "manual", cost_basis_locked: true)
    listed = Security.create!(ticker: "SAP", name: "SAP", exchange_operating_mic: "XETR")
    other = ibkr_holding_on(listed, Date.new(2026, 5, 7), currency: "EUR", conid: "14205")

    @resolver.resolve_security(listed_row("SAP", "IBIS", "14204", currency: "EUR"))

    assert_equal old_row, trade.reload.trade.security
    assert_equal old_row, moved.reload.security
    assert_not other.reload.cost_basis_locked
  end

  test "a snapshot tries the row without an exchange when the contract's other row is taken" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    alternate = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XFRA")
    ibkr_holding_on(alternate, Date.new(2026, 5, 6)).update_columns(security_locked: true)
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other = other_provider_holding_on(listed, Date.new(2026, 5, 8))
    other.dup.tap { |holding| holding.security = alternate }.save!
    # A trade without its listing leaves the history unchecked.
    @ibkr_account.update!(raw_activities_payload: { "trades" => [ trade_row("ADSK", "265681", "1", listing_exchange: "") ] })

    assert process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal old_row, @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD").security
  end

  test "a snapshot placed on a fallback row is not taken for a remap once it returns to its listing" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other = other_provider_holding_on(listed, Date.new(2026, 5, 8))
    process_holdings(position("ADSK", "265681", "NASDAQ"))
    assert_equal old_row, @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD").security
    other.destroy!
    # A trade without its listing leaves the history where it is.
    @ibkr_account.update!(raw_activities_payload: { "trades" => [ trade_row("ADSK", "265681", "1", listing_exchange: "") ] })

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    imported = @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
    assert_equal listed, imported.security
    assert_not imported.security_remapped?
  end

  test "a snapshot another provider's holding takes in the import is reported unsaved" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    processor = IbkrAccount::HoldingsProcessor.new(@ibkr_account)
    processor.stubs(:occupied_by_other?).returns(false)
    other_provider_holding_on(listed, Date.new(2026, 5, 8))
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ") ])

    assert_equal false, processor.process
    assert_not @account.holdings.exists?(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
  end

  test "a snapshot meeting another contract's IBKR snapshot leaves it alone" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other = ibkr_holding_on(listed, Date.new(2026, 5, 8), conid: "272093")

    assert process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal 1, other.reload.qty
    assert_equal "ibkr_U1234567_272093_2026-05-08_USD", other.external_id
    assert_equal old_row, @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD").security
  end

  test "an item sync records an account whose activity import rejected a row" do
    @ibkr_account.update!(raw_holdings_payload: [], raw_activities_payload: {
      "trades" => [ trade_row("ADSK", "265681", "2").merge("trade_date" => "1800-01-01") ]
    })
    item = @ibkr_account.ibkr_item
    item.stubs(:import_latest_ibkr_data)
    item.stubs(:schedule_account_syncs).returns([])
    IbkrAccount::Processor.any_instance.expects(:update_account_balance_and_anchor!).once.returns(stub(success?: true))
    sync = item.syncs.create!

    IbkrItem::Syncer.new(item).perform_sync(sync)

    assert_equal [ "partial_import" ], sync.reload.sync_stats["errors"].map { |error| error["category"] }
  end

  test "history stays whole when a calculated holding would meet another contract's snapshot" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    snapshot = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    calculated = @account.holdings.create!(
      security: old_row, date: Date.new(2026, 5, 6), qty: 1, price: 1, amount: 1, currency: "USD",
      cost_basis: 5, cost_basis_source: "manual", cost_basis_locked: true
    )
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other = ibkr_holding_on(listed, Date.new(2026, 5, 6), conid: "272093")

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal old_row, trade.reload.trade.security
    assert_equal old_row, snapshot.reload.security
    assert_equal old_row, calculated.reload.security
    assert_not other.reload.cost_basis_locked
  end

  test "history stays whole when another provider's snapshot has a moving snapshot's day" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    snapshot = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    snaptrade = other_provider_holding_on(listed, Date.new(2026, 5, 7))

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal old_row, trade.reload.trade.security
    assert_equal old_row, snapshot.reload.security
    assert_equal listed, snaptrade.reload.security
  end

  test "history stays whole when a calculated holding that would follow cannot move" do
    [
      ->(listed) { other_provider_holding_on(listed, Date.new(2026, 5, 6)) },
      lambda do |listed|
        elsewhere = Security.create!(ticker: "TGT", name: "Target")
        @account.holdings.create!(
          security: listed, provider_security: elsewhere, security_locked: true,
          date: Date.new(2026, 5, 6), qty: 1, price: 1, amount: 1, currency: "USD"
        )
      end
    ].each_with_index do |blocker, index|
      ticker = "ADS#{index}"
      old_row = Security.create!(ticker: ticker, name: ticker)
      trade = ibkr_trade_on(old_row, "ibkr_trade_#{index}", currency: "USD")
      snapshot = ibkr_holding_on(old_row, Date.new(2026, 5, 7), conid: "26568#{index}")
      calculated = @account.holdings.create!(
        security: old_row, date: Date.new(2026, 5, 6), qty: 1, price: 1, amount: 1, currency: "USD",
        cost_basis: 5, cost_basis_source: "manual", cost_basis_locked: true
      )
      listed = Security.create!(ticker: ticker, name: ticker, exchange_operating_mic: "XNAS")
      blocking = blocker.call(listed)

      @resolver.resolve_security(listed_row(ticker, "NASDAQ", "26568#{index}"))

      assert_equal old_row, trade.reload.trade.security
      assert_equal old_row, snapshot.reload.security
      assert_equal old_row, calculated.reload.security
      assert_not blocking.reload.cost_basis_locked
    end
  end

  test "a carried cost basis is not copied onto the listing's snapshot" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    carried = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    carried.update_columns(cost_basis: 5, cost_basis_source: "manual", cost_basis_locked: true, cost_basis_carried: true)
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    kept = ibkr_holding_on(listed, Date.new(2026, 5, 7), conid: nil)

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_not Holding.exists?(carried.id)
    assert_not kept.reload.cost_basis_locked
  end

  test "rejected trade, cash and position rows count as incomplete" do
    result = process_activities(
      trades: [ trade_row("ADSK", "265681", "2").merge("quantity" => "-") ],
      cash_transactions: [ dividend_row("265681").merge("amount" => "-") ]
    )
    assert_equal [ "trade 2", "cash 4002" ], result[:failed_rows]

    assert_equal false, process_holdings(position("ADSK", "265681", "NASDAQ").merge("cost_basis_price" => "-"))
  end

  test "trade, cash and position rows missing a field they need count as incomplete" do
    result = process_activities(
      trades: [
        trade_row("ADSK", "265681", "2").merge("quantity" => ""),
        trade_row("ADSK", "265681", "3").merge("trade_price" => nil),
        trade_row("EURUSD", "1", "4").merge("asset_category" => "CASH", "quantity" => "")
      ],
      cash_transactions: [
        dividend_row("265681").merge("amount" => ""),
        dividend_row("265681").merge("transaction_id" => "4003", "amount" => "0", "currency" => "")
      ]
    )
    assert_equal [ "trade 2", "trade 3", "cash 4002" ], result[:failed_rows]

    assert_equal false, process_holdings(position("ADSK", "265681", "NASDAQ").merge("mark_price" => ""))
  end

  test "a placement released for a snapshot that then fails to import is kept" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other = other_provider_holding_on(listed, Date.new(2026, 5, 8))
    process_holdings(position("ADSK", "265681", "NASDAQ"))
    placed = @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
    assert_equal [ old_row.id, old_row.id ], [ placed.security_id, placed.provider_security_id ]
    other.destroy!
    # A trade without its listing leaves the history where it is.
    @ibkr_account.update!(raw_activities_payload: { "trades" => [ trade_row("ADSK", "265681", "1", listing_exchange: "") ] })
    Account::ProviderImportAdapter.any_instance.stubs(:import_holding).returns(nil)

    assert_equal false, process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal old_row.id, placed.reload.provider_security_id
  end

  test "an import whose balance could not be written is incomplete" do
    processor = IbkrAccount::Processor.new(@ibkr_account)
    processor.stubs(:process_holdings).returns(true)
    processor.stubs(:process_activities).returns(true)
    processor.stubs(:update_account_balance_and_anchor!).returns(stub(success?: false))

    assert_equal false, processor.process

    processor.stubs(:update_account_balance_and_anchor!).returns(stub(success?: true))
    assert_equal true, processor.process
  end

  test "calculated holdings that stay behind do not hold the contract's history back" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    manual = manual_trade_on(old_row)
    snapshot = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    calculated = @account.holdings.create!(security: old_row, date: Date.new(2026, 5, 6), qty: 1, price: 1, amount: 1, currency: "USD")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    ibkr_holding_on(listed, Date.new(2026, 5, 6), conid: "272093")

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal listed, trade.reload.trade.security
    assert_equal listed, snapshot.reload.security
    assert_equal old_row, manual.reload.trade.security
    assert_equal old_row, calculated.reload.security
  end

  test "a move that would leave a holding behind is rolled back whole" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    snapshot = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    anchors = [ old_row, listed ].map do |security|
      @account.holdings.create!(
        security: security, date: Date.new(2026, 5, 6), qty: 1, price: 1, amount: 1, currency: "USD",
        cost_basis: 5, cost_basis_source: "manual", cost_basis_locked: true
      )
    end
    # A cost basis saved on the listing after the check finds the move whole.
    @resolver.stubs(:movable_contract_history?).returns(true)

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal old_row, trade.reload.trade.security
    assert_equal old_row, snapshot.reload.security
    assert_equal [ old_row, listed ], anchors.map { |holding| holding.reload.security }
  end

  test "a snapshot that fails to save leaves the contract's history where it was" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    snapshot = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")

    assert_equal false, process_holdings(position("ADSK", "265681", "NASDAQ").merge("mark_price" => "-1"))
    Account::ProviderImportAdapter.any_instance.stubs(:import_holding).returns(nil)
    assert_equal false, process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal old_row, trade.reload.trade.security
    assert_equal old_row, snapshot.reload.security
    assert_not @account.holdings.exists?(security: listed)
  end

  test "a snapshot imported again stays with the history that could not move" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    replayed = ibkr_holding_on(old_row, Date.new(2026, 5, 8))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 6))

    assert process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal old_row, replayed.reload.security
    assert_equal old_row, trade.reload.trade.security
  end

  test "a new snapshot takes only its own contract's earlier corrections" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    target = Security.create!(ticker: "TGT", name: "Target")
    other_contract = ibkr_holding_on(listed, Date.new(2026, 5, 7), conid: "272093")
    other_contract.update_columns(security_id: target.id, provider_security_id: listed.id, security_locked: true)

    assert process_holdings(position("ADSK", "265681", "NASDAQ"))

    imported = @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
    assert_equal listed, imported.security
    assert_not imported.security_locked?
  end

  test "a replayed trade stays on the security the user remapped its position to" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    target = Security.create!(ticker: "TGT", name: "Target")
    holding = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    trade = ibkr_trade_on(old_row, "ibkr_trade_9", currency: "USD")
    holding.remap_security!(target)

    result = process_activities(trades: [ trade_row("ADSK", "265681", "9", listing_exchange: "NASDAQ").merge("quantity" => "2") ])

    assert_equal [ 1, [] ], [ result[:trades], result[:failed_rows] ]
    assert_equal [ target, 2 ], [ trade.reload.trade.security, trade.trade.qty ]
    assert_not Security.exists?(ticker: "ADSK", exchange_operating_mic: "XNAS")
  end

  test "another provider's remap does not hold a replayed trade off its listing" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    xfra = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XFRA")
    trade = ibkr_trade_on(old_row, "ibkr_trade_9", currency: "USD")
    other_provider_holding_on(old_row, Date.new(2026, 5, 7))
      .update_columns(provider_security_id: xfra.id, security_locked: true)

    process_activities(trades: [ trade_row("ADSK", "265681", "9", listing_exchange: "NASDAQ") ])

    assert_equal Security.find_by!(ticker: "ADSK", exchange_operating_mic: "XNAS"), trade.reload.trade.security
  end

  test "a replayed trade stays where the user remapped it after its holding merged into another provider's" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    target = Security.create!(ticker: "TGT", name: "Target")
    holding = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    other_provider_holding_on(target, Date.new(2026, 5, 7))
    trade = ibkr_trade_on(old_row, "ibkr_trade_9", currency: "USD")
    holding.remap_security!(target)
    assert_not @account.holdings.exists?(account_provider_id: @ibkr_account.account_provider.id)

    result = process_activities(trades: [ trade_row("ADSK", "265681", "9", listing_exchange: "NASDAQ").merge("quantity" => "2") ])

    assert_equal [ 1, [] ], [ result[:trades], result[:failed_rows] ]
    assert_equal [ target, 2 ], [ trade.reload.trade.security, trade.trade.qty ]
  end

  test "a replayed trade stays with history that could not move to its listing" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_9", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 6))

    result = process_activities(trades: [ trade_row("ADSK", "265681", "9", listing_exchange: "NASDAQ").merge("quantity" => "2") ])

    assert_equal [ 1, [] ], [ result[:trades], result[:failed_rows] ]
    assert_equal [ old_row, 2 ], [ trade.reload.trade.security, trade.trade.qty ]
  end

  test "a new snapshot goes beside history that could not move to its listing" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 6))

    assert process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal old_row, @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD").security
    assert_equal old_row, trade.reload.trade.security
  end

  test "a dividend goes with history that could not move to its listing" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 6))
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ") ])

    process_activities(cash_transactions: [ dividend_row("265681") ])

    assert_equal old_row.id, dividend_security_id
  end

  test "a new snapshot takes over a calculated holding beside history that could not move" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    calculated = @account.holdings.create!(security: old_row, date: Date.new(2026, 5, 8), qty: 1, price: 1, amount: 1, currency: "USD")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 6))

    assert process_holdings(position("ADSK", "265681", "NASDAQ"))

    imported = @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
    assert_equal [ old_row, calculated.id ], [ imported.security, imported.id ]
    assert_not @account.holdings.exists?(security: listed, date: Date.new(2026, 5, 8))
  end

  test "a snapshot taking over a calculated holding keeps the cost basis the user locked before" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6)).update_columns(cost_basis: 250, cost_basis_source: "manual", cost_basis_locked: true)
    calculated = @account.holdings.create!(security: old_row, date: Date.new(2026, 5, 8), qty: 1, price: 1, amount: 1, currency: "USD")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 6))

    assert process_holdings(position("ADSK", "265681", "NASDAQ"))

    imported = @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
    assert_equal [ calculated.id, 250, true, true ], [ imported.id, imported.cost_basis.to_i, imported.cost_basis_locked, imported.cost_basis_carried ]
  end

  test "a snapshot taking over a calculated holding the user locked keeps that lock" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6)).update_columns(cost_basis: 250, cost_basis_source: "manual", cost_basis_locked: true)
    calculated = @account.holdings.create!(
      security: old_row, date: Date.new(2026, 5, 8), qty: 1, price: 1, amount: 1, currency: "USD",
      cost_basis: 180, cost_basis_source: "manual", cost_basis_locked: true
    )
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 6))

    assert process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal [ 180, true, false ], [ calculated.reload.cost_basis.to_i, calculated.cost_basis_locked, calculated.cost_basis_carried ]
  end

  test "a snapshot placed beside a taken listing does not pull the contract's trades off it" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    trade = ibkr_trade_on(listed, "ibkr_trade_9", currency: "USD")
    ibkr_holding_on(listed, Date.new(2026, 5, 6))
    ibkr_holding_on(old_row, Date.new(2026, 5, 8)).update_columns(provider_security_id: old_row.id)
    other_provider_holding_on(listed, Date.new(2026, 5, 8))

    result = process_activities(trades: [ trade_row("ADSK", "265681", "9", listing_exchange: "NASDAQ").merge("quantity" => "2") ])

    assert_equal [ 1, [] ], [ result[:trades], result[:failed_rows] ]
    assert_equal [ listed, 2 ], [ trade.reload.trade.security, trade.trade.qty ]
  end

  test "a report without the listing keeps a contract on its listing past a snapshot placed beside it" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    ibkr_holding_on(listed, Date.new(2026, 5, 6))
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    other_provider_holding_on(listed, Date.new(2026, 5, 7))

    assert process_holdings(position("ADSK", "265681", nil))

    assert_equal listed, @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD").security
  end

  test "a report without the listing keeps a contract beside its latest history when the listing was free" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    ibkr_holding_on(listed, Date.new(2026, 5, 6))
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))

    assert process_holdings(position("ADSK", "265681", nil))

    assert_equal old_row, @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD").security
  end

  test "a row this connection's own remap came from is not adopted" do
    old_row = Security.create!(ticker: "ASML", name: "ASML")
    target = Security.create!(ticker: "TGT", name: "Target")
    ibkr_holding_on(target, Date.new(2026, 5, 6)).update_columns(provider_security_id: old_row.id, security_locked: true)
    ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "EUR", conid: "117902840")

    @resolver.resolve_security(listed_row("ASML", "AEB", "117902840", currency: "EUR"))

    assert_nil old_row.reload.exchange_operating_mic
  end

  test "a row another provider's remap came from is not adopted" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    target = Security.create!(ticker: "TGT", name: "Target")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    other_provider_holding_on(target, Date.new(2026, 5, 7)).update_columns(provider_security_id: old_row.id, security_locked: true)

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_nil old_row.reload.exchange_operating_mic
  end

  test "history held back by two listings in the report keeps the contract's new snapshot with it" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")

    process_holdings(position("ADSK", "265681", "NASDAQ"), position("ADSK", "999", "IBIS"))

    assert_equal old_row, @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD").security
  end

  test "a row without the listing does not cancel history held back by another named listing" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    @ibkr_account.update!(raw_activities_payload: {
      "trades" => [ trade_row("ADSK", "999", "2", listing_exchange: "IBIS"), trade_row("ADSK", "888", "3", listing_exchange: "") ]
    })

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal old_row, @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD").security
  end

  test "a replayed trade already on its listing stays there when history is held back" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    trade = ibkr_trade_on(listed, "ibkr_trade_9", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    other_provider_holding_on(listed, Date.new(2026, 5, 6))

    result = process_activities(trades: [
      trade_row("ADSK", "265681", "9", listing_exchange: "NASDAQ").merge("quantity" => "2"),
      trade_row("ADSK", "999", "10", listing_exchange: "IBIS")
    ])

    assert_equal [], result[:failed_rows]
    assert_equal [ listed, 2 ], [ trade.reload.trade.security, trade.trade.qty ]
  end

  test "history the locked recheck holds back keeps a replayed trade with it" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_9", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    processor = IbkrAccount::ActivitiesProcessor.new(@ibkr_account)
    processor.stubs(:movable_contract_history?).returns(true).then.returns(false)
    @ibkr_account.update!(raw_activities_payload: { "trades" => [ trade_row("ADSK", "265681", "9", listing_exchange: "NASDAQ").merge("quantity" => "2") ] })

    result = processor.process

    assert_equal [ 1, [] ], [ result[:trades], result[:failed_rows] ]
    assert_equal [ old_row, 2 ], [ trade.reload.trade.security, trade.trade.qty ]
  end

  test "a replayed trade stays on a listing that has the contract's history when the locked recheck refuses" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    trade = ibkr_trade_on(listed, "ibkr_trade_9", currency: "USD")
    ibkr_holding_on(listed, Date.new(2026, 5, 5))
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    other_provider_holding_on(listed, Date.new(2026, 5, 6))
    processor = IbkrAccount::ActivitiesProcessor.new(@ibkr_account)
    processor.stubs(:movable_contract_history?).returns(true).then.returns(false)
    @ibkr_account.update!(raw_activities_payload: { "trades" => [ trade_row("ADSK", "265681", "9", listing_exchange: "NASDAQ").merge("quantity" => "2") ] })

    result = processor.process

    assert_equal [ 1, [] ], [ result[:trades], result[:failed_rows] ]
    assert_equal [ listed, 2 ], [ trade.reload.trade.security, trade.trade.qty ]
  end

  test "a failed row keeps the history decisions of rows that committed" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_9", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 6))
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ").except("currency") ])
    @ibkr_account.update!(raw_activities_payload: {
      "trades" => [ trade_row("ADSK", "265681", "9", listing_exchange: "NASDAQ"), trade_row("MSFT", "272093", "77") ],
      "cash_transactions" => [ dividend_row("265681") ]
    })
    processor = IbkrAccount::ActivitiesProcessor.new(@ibkr_account)
    processor.stubs(:user_remapped_trade_security).with { |row| row[:trade_id] == "77" }.raises(StandardError, "boom")
    processor.stubs(:user_remapped_trade_security).with { |row| row[:trade_id] != "77" }.returns(nil)

    result = processor.process

    assert_equal [ "trade 77" ], result[:failed_rows]
    assert_equal old_row.id, dividend_security_id
  end

  test "a dividend finds held-back history when the position names no currency" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_9", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 6))
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ").except("currency") ])

    process_activities(
      trades: [ trade_row("ADSK", "265681", "9", listing_exchange: "NASDAQ") ],
      cash_transactions: [ dividend_row("265681") ]
    )

    assert_equal old_row.id, dividend_security_id
  end

  test "a dividend finds held-back history by the currency of its listing's rows" do
    old_row = Security.create!(ticker: "ASML", name: "ASML")
    ibkr_trade_on(old_row, "ibkr_trade_9", currency: "EUR")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6), currency: "EUR", conid: "117902840")
    listed = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XAMS")
    other_provider_holding_on(listed, Date.new(2026, 5, 6)).update_columns(currency: "EUR")
    @ibkr_account.update!(raw_holdings_payload: [ position("ASML", "117902840", "AEB", currency: "EUR").except("currency") ])

    process_activities(
      trades: [
        trade_row("ASML", "117902840", "1", listing_exchange: ""),
        trade_row("ASML", "117902840", "9", currency: "EUR", listing_exchange: "AEB")
      ],
      cash_transactions: [ dividend_row("117902840") ]
    )

    assert_equal old_row.id, dividend_security_id
  end

  test "a snapshot whose row is gone after the import is reported unsaved" do
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    Account::ProviderImportAdapter.any_instance.stubs(:import_holding)
      .returns(Holding.new(id: SecureRandom.uuid, external_id: "ibkr_U1234567_265681_2026-05-08_USD"))

    assert_equal false, process_holdings(position("ADSK", "265681", "NASDAQ"))
  end

  test "a new snapshot is unsaved when the row its history stayed on is taken that day" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other = other_provider_holding_on(listed, Date.new(2026, 5, 6))
    other.dup.tap { |holding| holding.assign_attributes(security: old_row, date: Date.new(2026, 5, 8)) }.save!

    assert_equal false, process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_not @account.holdings.exists?(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
  end

  test "a manual dividend the user edited, which the import links, moves no history" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    manual = @account.entries.create!(
      date: Date.new(2026, 5, 8), amount: -2.5, currency: "USD", name: "Dividend", user_modified: true,
      entryable: Transaction.new(extra: { "security_id" => old_row.id })
    )
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ") ])

    process_activities(cash_transactions: [ dividend_row("265681") ])

    assert_equal "ibkr_cash_4002", manual.reload.external_id
    assert_equal old_row, trade.reload.trade.security
  end

  test "a dividend the user edited moves no history" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    snapshot = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    @account.entries.create!(
      date: Date.new(2026, 5, 8), amount: -2.5, currency: "USD", name: "Dividend", source: "ibkr",
      external_id: "ibkr_cash_4002", user_modified: true, entryable: Transaction.new(extra: { "security_id" => old_row.id })
    )
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ") ])

    process_activities(cash_transactions: [ dividend_row("265681") ])

    assert_equal old_row, trade.reload.trade.security
    assert_equal old_row, snapshot.reload.security
    assert_equal old_row.id, dividend_security_id
  end

  test "an item sync reports history rows the import gave up on" do
    @ibkr_account.update!(raw_holdings_payload: [], raw_activities_payload: {})
    item = @ibkr_account.ibkr_item
    item.stubs(:import_latest_ibkr_data).returns(
      { success: true, skipped_history_rows: [ { ibkr_account_id: "U1234567", failed_rows: [ "trade 2" ] } ] }
    )
    item.stubs(:schedule_account_syncs).returns([])
    IbkrAccount::Processor.any_instance.stubs(:update_account_balance_and_anchor!).returns(stub(success?: true))
    sync = item.syncs.create!

    IbkrItem::Syncer.new(item).perform_sync(sync)

    errors = sync.reload.sync_stats["errors"]
    assert_equal [ "partial_import" ], errors.map { |error| error["category"] }
    assert_includes errors.first["message"], "trade 2"
  end

  test "another provider's remapped row is still refreshed when its id changes" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    target = Security.create!(ticker: "TGT", name: "Target")
    provider = AccountProvider.new(account: @account, provider_type: "SimplefinAccount", provider_id: SecureRandom.uuid)
    provider.save!(validate: false)
    remapped = @account.holdings.create!(
      security: target, provider_security_id: listed.id, security_locked: true, account_provider_id: provider.id,
      date: Date.new(2026, 5, 8), qty: 1, price: 1, amount: 1, currency: "USD", external_id: "lot_a"
    )

    Account::ProviderImportAdapter.new(@account).import_holding(
      security: listed, quantity: 2, amount: 2, price: 1, currency: "USD", date: Date.new(2026, 5, 8),
      external_id: "lot_b", source: "simplefin", account_provider_id: provider.id
    )

    assert_equal 2, remapped.reload.qty
    assert_equal target, remapped.security
  end

  test "a fallback snapshot does not copy a cost basis locked on another row" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    ibkr_holding_on(listed, Date.new(2026, 5, 6)).update_columns(cost_basis: 123, cost_basis_source: "manual", cost_basis_locked: true)
    other_provider_holding_on(listed, Date.new(2026, 5, 8))

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    imported = @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
    assert_equal old_row, imported.security
    assert_not imported.cost_basis_locked
    assert_equal 300, imported.cost_basis
  end

  test "a snapshot does not take over another contract's holding remapped off its listing" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    target = Security.create!(ticker: "TGT", name: "Target")
    remapped = ibkr_holding_on(target, Date.new(2026, 5, 8), conid: "272093")
    remapped.update_columns(security_locked: true, provider_security_id: listed.id)

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal "ibkr_U1234567_272093_2026-05-08_USD", remapped.reload.external_id
    assert_equal 1, remapped.qty
    assert_equal listed, @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD").security
  end

  test "an item sync records an account imported in part" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 8))
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ") ])
    item = @ibkr_account.ibkr_item
    item.stubs(:import_latest_ibkr_data)
    item.stubs(:schedule_account_syncs).returns([])
    sync = item.syncs.create!

    IbkrItem::Syncer.new(item).perform_sync(sync)

    assert_equal [ "partial_import" ], sync.reload.sync_stats["errors"].map { |error| error["category"] }
  end

  test "a dividend on a trade repeated without its listing goes to that trade's security" do
    xams = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XAMS")
    xnas = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XNAS")
    ibkr_trade_on(xams, "ibkr_trade_9", currency: "EUR")
    ibkr_holding_on(xnas, Date.new(2026, 5, 7), conid: "4652")

    process_activities(
      trades: [ trade_row("ASML", "117902840", "9", currency: "EUR") ],
      cash_transactions: [ dividend_row("117902840", currency: "EUR") ]
    )

    assert_equal xams.id, dividend_security_id
  end

  test "a contract the import put on another listing moves to its own" do
    xnas = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XNAS")
    trade = ibkr_trade_on(xnas, "ibkr_trade_1", currency: "EUR")
    held = ibkr_holding_on(xnas, Date.new(2026, 5, 7), currency: "EUR", conid: "117902840")
    us = ibkr_holding_on(xnas, Date.new(2026, 5, 7), currency: "USD", conid: "4652")

    process_holdings(position("ASML", "117902840", "AEB", currency: "EUR"))

    xams = Security.find_by!(ticker: "ASML", exchange_operating_mic: "XAMS")
    assert_equal xams, trade.reload.trade.security
    assert_equal xams, held.reload.security
    assert_equal xnas, us.reload.security
    assert_equal "XNAS", xnas.reload.exchange_operating_mic
  end

  test "an IBKR holding remapped onto the listed row from another position keeps both" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    moved = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    moved.update_columns(cost_basis: 5, cost_basis_source: "manual", cost_basis_locked: true)
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    remapped = ibkr_holding_on(listed, Date.new(2026, 5, 7), conid: "272093")
    remapped.update_columns(security_locked: true, provider_security_id: Security.create!(ticker: "MSFT", name: "Microsoft").id)

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal old_row, moved.reload.security
    assert_not remapped.reload.cost_basis_locked
  end

  test "a snapshot meeting an IBKR holding remapped there from another position goes to the free row" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    remapped = ibkr_holding_on(listed, Date.new(2026, 5, 8), conid: "272093")
    remapped.update_columns(security_locked: true, provider_security_id: Security.create!(ticker: "MSFT", name: "Microsoft").id)

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal "ibkr_U1234567_272093_2026-05-08_USD", remapped.reload.external_id
    assert_equal 1, remapped.qty
    assert_equal old_row, @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD").security
  end

  test "a snapshot whose history just moved to the listing falls back to the free row without one" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other = other_provider_holding_on(listed, Date.new(2026, 5, 8))

    assert process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal listed, trade.reload.trade.security
    imported = @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
    assert_equal old_row, imported.security
    assert_not imported.security_remapped?
    assert_equal 1, other.reload.qty
  end

  test "a fallback snapshot takes no correction from a later day" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_holding_on(old_row, Date.new(2026, 5, 10)).update_columns(
      security_locked: true, cost_basis: 123, cost_basis_source: "manual", cost_basis_locked: true
    )
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 8))

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    imported = @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
    assert_equal old_row, imported.security
    assert_not imported.cost_basis_locked
    assert_equal 300, imported.cost_basis
  end

  test "a sync with an unsaved snapshot does not anchor the balance" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 8))
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", "NASDAQ") ])
    IbkrAccount::Processor.any_instance.expects(:update_account_balance_and_anchor!).never

    IbkrAccount::Processor.new(@ibkr_account).process

    assert DebugLogEntry.exists?(message: "Skipped IBKR anchor: holdings_ok=false, activities_ok=true")
  end

  test "a holding the user remapped onto the old row keeps its history there" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    manual_trade_on(old_row)
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7)).update_columns(security_locked: true)
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal old_row, trade.reload.trade.security
    assert_not_equal listed, trade.trade.security
  end

  test "a row the user remapped onto the listed row from another position is not claimed" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    manual_trade_on(old_row)
    held = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    elsewhere = Security.create!(ticker: "OTHER", name: "Other")
    remapped = @account.holdings.create!(
      security: listed, date: Date.new(2026, 5, 7), qty: 5, price: 1, amount: 5, currency: "USD",
      security_locked: true, provider_security_id: elsewhere.id
    )

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal old_row, held.reload.security
    remapped.reload
    assert_equal 5, remapped.qty
    assert_nil remapped.account_provider_id
  end

  test "a first snapshot facing another provider's holding goes to the contract's other row" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    manual_trade_on(old_row)
    ibkr_holding_on(old_row, Date.new(2026, 5, 7)).update_columns(security_locked: true)
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other = other_provider_holding_on(listed, Date.new(2026, 5, 8))

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    imported = @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
    assert_equal old_row, imported.security
    assert_equal 10, imported.qty
    assert_equal 1, other.reload.qty
  end

  test "a first snapshot with nowhere else to go is reported, not saved" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other = other_provider_holding_on(listed, Date.new(2026, 5, 8))

    assert_difference -> { DebugLogEntry.where(message: "IBKR position not saved: another holding takes its security that day").count }, 1 do
      process_holdings(position("ADSK", "265681", "NASDAQ"))
    end

    assert_not @account.holdings.exists?(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
    assert_equal 1, other.reload.qty
  end

  test "a row given another contract's holding while it was being adopted is not adopted" do
    process_holdings(position("ADSK", "265681", nil))
    security = Security.find_by!(ticker: "ADSK")
    during_adoption { ibkr_holding_on(security, Date.new(2026, 5, 6), conid: "999") unless @account.holdings.exists?(date: Date.new(2026, 5, 6)) }

    resolved = @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_nil security.reload.exchange_operating_mic
    assert_not_equal security, resolved
  end

  test "a trade section with the listing left blank is not taken as reporting one exchange" do
    process_holdings(position("ADSK", "265681", nil))
    security = Security.find_by!(ticker: "ADSK")
    @ibkr_account.update!(raw_activities_payload: {
      "trades" => [ { "asset_category" => "STK", "symbol" => "ADSK", "conid" => "265681", "currency" => "USD", "listing_exchange" => "" } ]
    })

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_nil security.reload.exchange_operating_mic
  end

  test "history is read again once the account is locked" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    manual_trade_on(old_row)
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    @resolver.stubs(:movable_contract_history?).returns(true).then.returns(false)

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal old_row, trade.reload.trade.security
  end

  test "a calculated holding facing a row remapped there from another position stays" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    calculated = @account.holdings.create!(
      security: old_row, date: Date.new(2026, 5, 6), qty: 1, price: 1, amount: 1, currency: "USD",
      cost_basis: 5, cost_basis_source: "manual", cost_basis_locked: true
    )
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    remapped = @account.holdings.create!(
      security: listed, date: Date.new(2026, 5, 6), qty: 5, price: 1, amount: 5, currency: "USD",
      security_locked: true, provider_security_id: Security.create!(ticker: "OTHER", name: "Other").id
    )

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal old_row, calculated.reload.security
    assert_not remapped.reload.cost_basis_locked
  end

  test "a first snapshot beside the contract's other row takes only this contract's corrections" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6))
    ibkr_holding_on(old_row, Date.new(2026, 5, 7), conid: "999").update_columns(
      cost_basis: 123, cost_basis_source: "manual", cost_basis_locked: true
    )
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 8))

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    imported = @account.holdings.find_by!(external_id: "ibkr_U1234567_265681_2026-05-08_USD")
    assert_equal old_row, imported.security
    assert_not imported.security_remapped?
    assert_not imported.cost_basis_locked
    assert_equal 300, imported.cost_basis
  end

  test "a row IBKR held for two contracts in one currency is not adopted" do
    old_row = Security.create!(ticker: "SAP", name: "SAP")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6), currency: "EUR", conid: "14204")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "EUR", conid: "14205")

    process_holdings(position("SAP", "14204", "IBIS", currency: "EUR"))

    assert_nil old_row.reload.exchange_operating_mic
    assert Security.exists?(ticker: "SAP", exchange_operating_mic: "XETR")
  end

  test "history two contracts shared stays after one leaves the report" do
    old_row = Security.create!(ticker: "SAP", name: "SAP")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "EUR")
    manual_trade_on(old_row, currency: "EUR")
    ibkr_holding_on(old_row, Date.new(2026, 5, 6), currency: "EUR", conid: "14204")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "EUR", conid: "14205")

    process_holdings(position("SAP", "14204", "IBIS", currency: "EUR"))

    assert_equal old_row, trade.reload.trade.security
  end

  test "a report row with an unmapped listing keeps the history where it is" do
    old_row = Security.create!(ticker: "SAP", name: "SAP")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "EUR")
    earlier = ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "EUR", conid: "14204")
    @ibkr_account.update!(raw_activities_payload: {
      "trades" => [ { "asset_category" => "STK", "symbol" => "SAP", "conid" => "99", "listing_exchange" => "GETTEX", "currency" => "EUR" } ]
    })

    process_holdings(position("SAP", "14204", "IBIS", currency: "EUR"))

    assert_nil old_row.reload.exchange_operating_mic
    assert_equal old_row, trade.reload.trade.security
    assert_equal old_row, earlier.reload.security
  end

  test "a trade section that leaves the listing out does not block adoption" do
    process_holdings(position("ADSK", "265681", nil))
    security = Security.find_by!(ticker: "ADSK")
    @ibkr_account.update!(raw_activities_payload: {
      "trades" => [ { "asset_category" => "STK", "symbol" => "ADSK", "conid" => "265681", "currency" => "USD" } ]
    })

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal "XNAS", security.reload.exchange_operating_mic
  end

  test "a row without a currency moves no history" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681").except("currency"))

    assert_equal old_row, trade.reload.trade.security
  end

  test "a dividend resolves with its contract's currency, not the account's" do
    old_row = Security.create!(ticker: "ASML", name: "ASML")
    usd_trade = ibkr_trade_on(old_row, "ibkr_trade_usd", currency: "USD")
    eur_trade = ibkr_trade_on(old_row, "ibkr_trade_eur", currency: "EUR")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "EUR", conid: "117902840")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7), currency: "USD", conid: "117902840")
    Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XAMS")
    @ibkr_account.update!(raw_holdings_payload: [ position("ASML", "117902840", "AEB", currency: "EUR") ])

    process_activities(cash_transactions: [ dividend_row("117902840", currency: "EUR") ])

    assert_equal "XAMS", Security.find(dividend_security_id).exchange_operating_mic
    assert_equal old_row, usd_trade.reload.trade.security
    assert_equal "XAMS", eur_trade.reload.trade.security.exchange_operating_mic
  end

  test "a remapped calculated holding stays on the old row" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    locked = @account.holdings.create!(security: old_row, date: Date.new(2026, 5, 6), qty: 1, price: 1, amount: 1, currency: "USD", security_locked: true)
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")

    assert_equal listed, @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))
    assert_equal old_row, locked.reload.security
  end

  test "a moved holding's provider identity follows it" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_trade_on(old_row, "ibkr_trade_1", currency: "USD")
    moved = ibkr_holding_on(old_row, Date.new(2026, 5, 7))
    moved.update_columns(provider_security_id: old_row.id)
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")

    @resolver.resolve_security(listed_row("ADSK", "NASDAQ", "265681"))

    assert_equal listed.id, moved.reload.provider_security_id
    assert_not moved.security_remapped?
  end

  test "a row deleted before it is locked is not adopted" do
    orphan = Security.create!(ticker: "ADSK", name: "ADSK")
    ibkr_holding_on(orphan, Date.new(2026, 5, 7))
    during_adoption do
      Holding.where(security_id: orphan.id).delete_all
      Security.where(id: orphan.id).delete_all
    end

    resolved = @resolver.resolve_security(row("ADSK", "NASDAQ"))

    assert_not Security.exists?(orphan.id)
    assert_equal "XNAS", resolved.exchange_operating_mic
  end

  test "another instrument sharing the symbol does not count as a second listing" do
    process_holdings(position("ADSK", "265681", nil))
    security = Security.find_by!(ticker: "ADSK")
    @ibkr_account.update!(raw_activities_payload: {
      "trades" => [ { "asset_category" => "OPT", "symbol" => "ADSK", "listing_exchange" => "AMEX" } ]
    })

    process_holdings(position("ADSK", "265681", "NASDAQ"))

    assert_equal "XNAS", security.reload.exchange_operating_mic
  end

  test "a symbol listed on two exchanges resolves to two securities" do
    process_holdings(
      position("ASML", "117902840", "AEB", currency: "EUR"),
      position("ASML", "4652", "NASDAQ", currency: "USD")
    )

    securities = Security.where(ticker: "ASML").order(:exchange_operating_mic)
    assert_equal %w[XAMS XNAS], securities.pluck(:exchange_operating_mic)
    assert_equal securities.ids.sort, @account.holdings.distinct.pluck(:security_id).sort
  end

  test "a row that held two listings is not given either exchange" do
    process_holdings(
      position("ASML", "117902840", nil, currency: "EUR"),
      position("ASML", "4652", nil, currency: "USD")
    )
    shared = Security.find_by!(ticker: "ASML")

    process_holdings(
      position("ASML", "117902840", "AEB", currency: "EUR"),
      position("ASML", "4652", "NASDAQ", currency: "USD")
    )

    assert_nil shared.reload.exchange_operating_mic
    assert_equal %w[XAMS XNAS], Security.where(ticker: "ASML").where.not(id: shared.id).order(:exchange_operating_mic).pluck(:exchange_operating_mic)
  end

  test "without a listing, the row the account holds is kept" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    @account.holdings.create!(security: listed, date: Date.new(2026, 5, 7), qty: 1, price: 1, amount: 1, currency: "USD")
    Security.create!(ticker: "ADSK", name: "ADSK")

    assert_equal listed, @resolver.resolve_security(row("ADSK", nil))
  end

  test "without a listing, another provider's holding in the account is not followed" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    unlisted = Security.create!(ticker: "ADSK", name: "ADSK")
    other_provider = AccountProvider.new(account: @account, provider_type: "SnaptradeAccount", provider_id: SecureRandom.uuid)
    other_provider.save!(validate: false)
    @account.holdings.create!(
      security: listed, account_provider_id: other_provider.id,
      date: Date.new(2026, 5, 7), qty: 1, price: 1, amount: 1, currency: "USD"
    )

    assert_equal unlisted, @resolver.resolve_security(row("ADSK", nil))
  end

  test "without a listing or a holding, the row without an exchange is preferred" do
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    unlisted = Security.create!(ticker: "ADSK", name: "ADSK")

    assert_equal unlisted, @resolver.resolve_security(row("ADSK", nil))
  end

  test "without a listing, a ticker with only listed rows resolves to the same one each time" do
    first = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XFRA")

    3.times { assert_equal first, @resolver.resolve_security(row("ADSK", nil)) }
  end

  test "resolves the listing without a linked account" do
    security = Resolver.new.resolve_security(row("MA", "NYSE"))

    assert_equal "XNYS", security.exchange_operating_mic
  end

  private

    def row(symbol, listing_exchange)
      { "asset_category" => "STK", "symbol" => symbol, "listing_exchange" => listing_exchange }.compact
    end

    def position(symbol, conid, listing_exchange, currency: "USD")
      {
        "asset_category" => "STK",
        "conid" => conid,
        "symbol" => symbol,
        "security_id" => "ISIN#{conid}",
        "security_id_type" => "ISIN",
        "listing_exchange" => listing_exchange,
        "position" => "10",
        "mark_price" => "230.00",
        "cost_basis_price" => "300.00",
        "currency" => currency,
        "fx_rate_to_base" => "1",
        "report_date" => "2026-05-08",
        "side" => "Long"
      }.compact
    end

    def ibkr_trade_on(security, external_id, currency:)
      @account.entries.create!(
        date: Date.new(2026, 3, 2), amount: 300, currency: currency, name: "Buy 1 #{security.ticker}",
        source: "ibkr", external_id: external_id,
        entryable: Trade.new(security: security, qty: 1, price: 300, currency: currency)
      )
    end

    def ibkr_holding_on(security, date, currency: "USD", conid: "265681")
      @account.holdings.create!(
        security: security, account_provider_id: @ibkr_account.account_provider.id,
        date: date, qty: 1, price: 1, amount: 1, currency: currency,
        external_id: conid && [ "ibkr", @ibkr_account.ibkr_account_id, conid, date, currency ].join("_")
      )
    end

    def manual_trade_on(security, currency: "USD")
      @account.entries.create!(
        date: Date.new(2026, 3, 3), amount: 300, currency: currency, name: "Buy 1 #{security.ticker}",
        entryable: Trade.new(security: security, qty: 1, price: 300, currency: currency)
      )
    end

    def other_provider_holding_on(security, date)
      provider = AccountProvider.new(account: @account, provider_type: "SnaptradeAccount", provider_id: SecureRandom.uuid)
      provider.save!(validate: false)
      @account.holdings.create!(
        security: security, account_provider_id: provider.id, date: date, qty: 1, price: 1, amount: 1, currency: "USD"
      )
    end

    def listed_row(symbol, listing_exchange, conid, currency: "USD")
      row(symbol, listing_exchange).merge("conid" => conid, "currency" => currency)
    end

    # Runs the block between the first look at the row without an exchange
    # and the lock taken to adopt it, as a concurrent change would land.
    def during_adoption(&block)
      @resolver.stubs(:reported_listing_mics).with { |*| block.call || true }.returns([])
    end

    def trade_row(symbol, conid, trade_id, currency: "USD", listing_exchange: nil)
      {
        "asset_category" => "STK", "symbol" => symbol, "conid" => conid, "trade_id" => trade_id,
        "transaction_id" => "#{trade_id}a", "quantity" => "1", "trade_price" => "300", "currency" => currency,
        "fx_rate_to_base" => "1", "buy_sell" => "BUY", "trade_date" => "2026-03-02", "listing_exchange" => listing_exchange
      }.compact
    end

    def dividend_row(conid, currency: "USD")
      {
        "transaction_id" => "4002", "type" => "Dividends", "amount" => "2.50", "currency" => currency,
        "fx_rate_to_base" => "1", "report_date" => "2026-05-08", "conid" => conid
      }
    end

    def dividend_security_id
      @account.entries.find_by!(external_id: "ibkr_cash_4002").transaction.extra["security_id"]
    end

    def process_activities(trades: [], cash_transactions: [])
      @ibkr_account.update!(raw_activities_payload: { "trades" => trades, "cash_transactions" => cash_transactions })
      IbkrAccount::ActivitiesProcessor.new(@ibkr_account).process
    end

    def process_holdings(*positions)
      @ibkr_account.update!(raw_holdings_payload: positions)
      IbkrAccount::HoldingsProcessor.new(@ibkr_account).process
    end
end
