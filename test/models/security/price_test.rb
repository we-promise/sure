require "test_helper"
require "ostruct"

class Security::PriceTest < ActiveSupport::TestCase
  include ProviderTestHelper

  setup do
    @provider = mock
    @security = securities(:aapl)
    @security.stubs(:price_data_provider).returns(@provider)
  end

  test "finds single security price in DB" do
    @provider.expects(:fetch_security_price).never
    price = security_prices(:one)

    assert_equal price, @security.find_or_fetch_price(date: price.date)
  end

  test "caches prices from provider to DB" do
    price_date = 10.days.ago.to_date

    expected_price = Security::Price.new(
      security: @security,
      date: price_date,
      price: 314.34,
      currency: "USD"
    )

    expect_provider_price(security: @security, price: expected_price, date: price_date)

    assert_difference "Security::Price.count", 1 do
      fetched_price = @security.find_or_fetch_price(date: price_date, cache: true)
      assert_equal expected_price.price, fetched_price.price
    end
  end

  test "reuses a Twelve Data weekend close only for the requested day" do
    friday = Date.new(2020, 7, 10)
    sunday = friday + 2.days
    close = stub_twelve_data_close(friday)
    expect_provider_price(security: @security, price: close, date: sunday).times(3)

    assert_equal close, @security.find_or_fetch_price(date: sunday)
    assert_equal friday, @security.find_or_fetch_price(date: sunday).date
    assert_not @security.prices.exists?(date: sunday)
    assert_equal close, @security.find_or_fetch_price(date: sunday, cache: false)
    travel 6.minutes do
      assert_equal close, @security.find_or_fetch_price(date: sunday)
    end

    monday = sunday + 1.day
    next_close = Security::Price.new(date: monday, price: 105, currency: "USD")
    expect_provider_price(security: @security, price: next_close, date: monday)
    assert_equal monday, @security.find_or_fetch_price(date: monday).date

    exact = @security.prices.create!(date: sunday, price: 101, currency: "USD")
    assert_equal exact, @security.find_or_fetch_price(date: sunday)
  end

  test "does not reuse a stored close that differs from the Twelve Data quote" do
    friday = Date.new(2020, 7, 10)
    sunday = friday + 2.days
    existing = @security.prices.create!(date: friday, price: 300, currency: "USD")
    close = stub_twelve_data_close(friday)
    expect_provider_price(security: @security, price: close, date: sunday).twice

    2.times { assert_equal close, @security.find_or_fetch_price(date: sunday) }
    assert_equal 300, existing.reload.price
  end

  test "reuses a price inserted while the provider request is in flight" do
    price_date = 30.years.ago.to_date
    existing_price = Security::Price.create!(
      security: @security,
      date: price_date,
      price: 300,
      currency: "USD"
    )
    provider_price = Security::Price.new(
      security: @security,
      date: price_date,
      price: 314.34,
      currency: "USD"
    )

    # Simulate the initial lookup losing a race to another price insert.
    @security.prices.expects(:find_by).with(date: price_date).returns(nil)
    expect_provider_price(security: @security, price: provider_price, date: price_date)

    assert_no_difference "Security::Price.count" do
      fetched_price = @security.find_or_fetch_price(date: price_date, cache: true)
      assert_equal provider_price.price, fetched_price.price
    end
    assert_equal 300, existing_price.reload.price
  end

  test "returns nil if no price found in DB or from provider" do
    security = securities(:aapl)
    Security::Price.delete_all # Clear any existing prices

    with_provider_response = provider_error_response(StandardError.new("Test error"))

    @provider.expects(:fetch_security_price)
             .with(symbol: security.ticker, exchange_operating_mic: security.exchange_operating_mic, date: Date.current)
             .returns(with_provider_response)

    assert_not @security.find_or_fetch_price(date: Date.current)
  end

  private
    def stub_twelve_data_close(date)
      Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
      @provider = Provider::TwelveData.new("test_api_key")
      @security.stubs(:price_data_provider).returns(@provider)
      Provider::SecurityConcept::Price.new(
        symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
        date: date, price: "314.34", currency: "USD"
      )
    end

    def expect_provider_price(security:, price:, date:)
      @provider.expects(:fetch_security_price)
               .with(symbol: security.ticker, exchange_operating_mic: security.exchange_operating_mic, date: date)
               .returns(provider_success_response(price))
    end

    def expect_provider_prices(security:, prices:, start_date:, end_date:)
      @provider.expects(:fetch_security_prices)
               .with(security, start_date: start_date, end_date: end_date)
               .returns(provider_success_response(prices))
    end
end
