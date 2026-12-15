require "test_helper"
require "ostruct"

class Security::ProviderSwitchTest < ActiveSupport::TestCase
  include ProviderTestHelper

  # Answers every price request with `prices` (date => price), in USD.
  class FakeProvider
    attr_reader :requests

    def initialize(prices)
      @prices = prices
      @requests = []
    end

    def fetch_security_prices(symbol:, exchange_operating_mic:, start_date:, end_date:)
      @requests << [ symbol, exchange_operating_mic ]
      rows = @prices.filter_map do |date, price|
        OpenStruct.new(symbol: symbol, date: date, price: price, currency: "USD") if date.between?(start_date, end_date)
      end
      Provider::Response.new(success?: true, data: rows, error: nil)
    end
  end

  setup do
    @user = users(:family_admin)
    @account = accounts(:investment)
    @security = securities(:aapl)
    @security.update!(price_provider: "yahoo_finance")
    @security.prices.delete_all
    @security.prices.create!(date: 3.days.ago.to_date, price: 999, currency: "USD")

    stub_securities_providers("yahoo_finance", "eodhd")
    @eodhd = FakeProvider.new((10.days.ago.to_date..Date.current).index_with { 200 })
    Security.stubs(:provider_for).returns(nil)
    Security.stubs(:provider_for).with("eodhd").returns(@eodhd)
    Security.stubs(:provider_for).with("yahoo_finance").returns(FakeProvider.new({}))
  end

  test "a listing the new provider shares replaces the security's price history" do
    switch = switch_to("AAPL", "XNAS")

    assert switch.in_place?
    assert switch.save, switch.error.inspect

    @security.reload
    assert_equal "eodhd", @security.price_provider
    assert_equal [ 200 ], @security.prices.distinct.pluck(:price).map(&:to_i), "the old provider's prices are gone"
    assert_equal [ [ "AAPL", "XNAS" ] ], @eodhd.requests.uniq
  end

  test "a listing other families hold keeps its provider" do
    other = families(:empty).accounts.create!(name: "Other Brokerage", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    other.holdings.create!(security: @security, date: Date.current, qty: 1, price: 999, amount: 999, currency: "USD")

    switch = switch_to("AAPL", "XNAS")

    assert_not switch.save
    assert_equal :shared, switch.error
    assert_equal "yahoo_finance", @security.reload.price_provider
    assert_equal [ 999 ], @security.prices.pluck(:price).map(&:to_i)
  end

  test "a provider with no prices changes nothing" do
    Security.stubs(:provider_for).with("eodhd").returns(FakeProvider.new({}))

    switch = switch_to("AAPL", "XNAS")

    assert_difference -> { DebugLogEntry.count }, 1 do
      assert_not switch.save
    end
    assert_equal :no_prices, switch.error
    assert_equal "yahoo_finance", @security.reload.price_provider
    assert_equal [ 999 ], @security.prices.pluck(:price).map(&:to_i)
  end

  test "a listing under another ticker takes this family's holdings and trades" do
    other = families(:empty).accounts.create!(name: "Other Brokerage", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    other.holdings.create!(security: @security, date: Date.current, qty: 1, price: 999, amount: 999, currency: "USD")
    trade_ids = @account.trades.where(security: @security).pluck(:id)

    switch = switch_to("AAPL.EUFUND", "EUFUND")

    assert_not switch.in_place?
    assert_equal [ @account ], switch.accounts
    assert switch.save, switch.error.inspect

    target = Security.find_by!(ticker: "AAPL.EUFUND", exchange_operating_mic: "EUFUND")
    assert_equal "eodhd", target.price_provider
    assert_equal "Apple", target.name
    assert target.prices.exists?
    assert_not @account.holdings.where(security: @security).exists?
    assert_equal trade_ids.sort, Trade.where(security: target).pluck(:id).sort
    assert other.holdings.where(security: @security).exists?, "another family keeps the old listing"
    assert_equal "yahoo_finance", @security.reload.price_provider
  end

  test "closes entered by hand stay on dates the new provider does not quote" do
    @security.update!(price_provider: nil, offline: true, offline_reason: nil)
    @security.prices.create!(date: 20.days.ago.to_date, price: 150, currency: "USD")
    Security::Price::ImportWindows.any_instance.stubs(:to_h).returns({})

    assert switch_to("AAPL", "XNAS").save

    assert_equal 150, @security.prices.find_by!(date: 20.days.ago.to_date).price.to_i
    assert_not @security.reload.offline?
  end

  test "switching to the provider already in use is refused" do
    switch = switch_to("AAPL", "XNAS", provider: "yahoo_finance")

    assert_not switch.save
    assert_equal :unchanged, switch.error
  end

  test "a provider that is not enabled is refused" do
    switch = switch_to("AAPL", "XNAS", provider: "tiingo")

    assert_not switch.save
    assert_equal :provider_unavailable, switch.error
  end

  private
    def switch_to(ticker, mic, provider: "eodhd")
      Security::ProviderSwitch.new(@security, ticker: ticker, exchange_operating_mic: mic, provider: provider, user: @user)
    end
end
