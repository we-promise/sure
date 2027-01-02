require "test_helper"

class IbkrAccount::ListingExchangeTest < ActiveSupport::TestCase
  include IbkrListingTestHelper

  class Resolver
    include IbkrAccount::DataHelpers

    public :resolve_security, :listing_exchange_mic

    def initialize(ibkr_account = nil)
      @ibkr_account = ibkr_account
    end
  end

  setup do
    setup_ibkr_account
    @resolver = Resolver.new(@ibkr_account)
  end

  test "maps IBKR listing exchange codes to MICs" do
    assert_equal "XNAS", @resolver.listing_exchange_mic(listing_exchange: "NASDAQ")
    assert_equal "XAMS", @resolver.listing_exchange_mic(listing_exchange: " aeb ")
    assert_equal "XETR", @resolver.listing_exchange_mic(listing_exchange: "IBIS2")
    assert_nil @resolver.listing_exchange_mic(listing_exchange: "SMART")
    assert_nil @resolver.listing_exchange_mic(listing_exchange: "")
    assert_nil @resolver.listing_exchange_mic({})
  end

  test "every mapped MIC is a known exchange" do
    IbkrAccount::DataHelpers::LISTING_EXCHANGE_MICS.each_value do |mic|
      assert Security::EXCHANGES.key?(mic), "#{mic} is not in config/exchanges.yml"
    end
  end

  test "a row with a listing resolves to that exchange's row, beside the row without one" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")

    assert_equal listed, @resolver.resolve_security(position("ADSK", "265681", "NASDAQ"))
    assert_nil old_row.reload.exchange_operating_mic
  end

  test "a row with a listing creates its exchange's row and leaves the row without one as it is" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")

    security = @resolver.resolve_security(position("ADSK", "265681", "NASDAQ"))

    assert_equal [ "ADSK", "XNAS" ], [ security.ticker, security.exchange_operating_mic ]
    assert_not_equal old_row, security
    assert_nil old_row.reload.exchange_operating_mic
  end

  test "a row without a listing stays on the row the account's IBKR position is on" do
    Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    ibkr_holding_on(listed, Date.new(2026, 5, 7))

    assert_equal listed, @resolver.resolve_security(position("ADSK", "265681", nil))
    assert_equal listed, @resolver.resolve_security(position("ADSK", "265681", "SMART"))
  end

  test "a row without a listing stays on its own contract's row before the ticker's latest" do
    xams = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XAMS")
    xnas = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XNAS")
    ibkr_holding_on(xams, Date.new(2026, 5, 6), conid: "117902840", currency: "EUR")
    ibkr_holding_on(xnas, Date.new(2026, 5, 7), conid: "4652")

    assert_equal xams, @resolver.resolve_security(position("ASML", "117902840", nil, currency: "EUR"))
    assert_equal xnas, @resolver.resolve_security(position("ASML", "555", nil))
  end

  test "a trade repeated without a listing stays on the security it was imported to" do
    xams = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XAMS")
    xnas = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XNAS")
    trade = ibkr_trade_on(xams, "9", currency: "EUR")
    ibkr_holding_on(xnas, Date.new(2026, 5, 7), conid: "4652")
    @ibkr_account.update!(raw_holdings_payload: [], raw_activities_payload: {
      "trades" => [ trade_row("ASML", "117902840", "9", currency: "EUR").merge("fx_rate_to_base" => "1.1") ]
    })

    IbkrAccount::ActivitiesProcessor.new(@ibkr_account).process

    assert_equal xams, trade.reload.trade.security
  end

  test "a trade repeated with a listing stays on the security it was imported to" do
    remapped = Security.create!(ticker: "ADSK", name: "ADSK")
    trade = ibkr_trade_on(remapped, "9")
    @ibkr_account.update!(raw_holdings_payload: [], raw_activities_payload: {
      "trades" => [ trade_row("ADSK", "265681", "9", listing_exchange: "NASDAQ") ]
    })

    IbkrAccount::ActivitiesProcessor.new(@ibkr_account).process

    assert_equal remapped, trade.reload.trade.security
  end

  test "a dividend without a listing follows its contract's imported trade" do
    xams = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XAMS")
    xnas = Security.create!(ticker: "ASML", name: "ASML", exchange_operating_mic: "XNAS")
    ibkr_trade_on(xams, "9", currency: "EUR")
    ibkr_holding_on(xnas, Date.new(2026, 5, 7), conid: "4652")
    @ibkr_account.update!(raw_holdings_payload: [], raw_activities_payload: {
      "trades" => [ trade_row("ASML", "117902840", "9", currency: "EUR").merge("fx_rate_to_base" => "1.1") ],
      "cash_transactions" => [ dividend_row("117902840", currency: "EUR").merge("fx_rate_to_base" => "1.1") ]
    })

    IbkrAccount::ActivitiesProcessor.new(@ibkr_account).process

    assert_equal xams.id, @account.entries.find_by!(external_id: "ibkr_cash_4002").transaction.extra["security_id"]
  end

  test "a row without a listing and no position picks the row without an exchange" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")

    assert_equal old_row, @resolver.resolve_security(position("ADSK", "265681", nil))
    old_row.destroy!
    assert_equal listed, @resolver.resolve_security(position("ADSK", "265681", nil))
  end

  test "another provider's holding does not decide where an unlisted row goes" do
    old_row = Security.create!(ticker: "ADSK", name: "ADSK")
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    other_provider_holding_on(listed, Date.new(2026, 5, 7))

    assert_equal old_row, @resolver.resolve_security(position("ADSK", "265681", nil))
  end

  test "trades and dividends follow the listing of their contract" do
    listed = Security.create!(ticker: "ADSK", name: "Autodesk", exchange_operating_mic: "XNAS")
    Security.create!(ticker: "ADSK", name: "ADSK")
    # The positions section of this query leaves the field out.
    @ibkr_account.update!(raw_holdings_payload: [ position("ADSK", "265681", nil).except("listing_exchange") ])

    IbkrAccount::ActivitiesProcessor.new(@ibkr_account).tap do
      @ibkr_account.update!(raw_activities_payload: {
        "trades" => [ trade_row("ADSK", "265681", "9", listing_exchange: "NASDAQ") ],
        "cash_transactions" => [ dividend_row("265681") ]
      })
    end.process

    assert_equal listed, @account.entries.find_by!(external_id: "ibkr_trade_9").trade.security
    assert_equal listed.id, @account.entries.find_by!(external_id: "ibkr_cash_4002").transaction.extra["security_id"]
  end
end
