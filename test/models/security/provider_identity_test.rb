require "test_helper"

class Security::ProviderIdentityTest < ActiveSupport::TestCase
  include ProviderTestHelper

  setup do
    @security = Security.create!(ticker: "FB", name: "Meta Platforms", exchange_operating_mic: "XNAS", country_code: "US", price_provider: "yahoo_finance")
    @provider = mock("schwab")
    @dates = [ 3.days.ago.to_date, 2.days.ago.to_date, 1.day.ago.to_date ]
  end

  test "verified when the provider's closes match Sure's on the same days" do
    store_prices(640.0)
    @provider.expects(:fetch_security_prices).returns(provider_success_response(provider_prices(648.0)))

    assert identity.verified?
  end

  test "not verified when the ticker now prices a different security" do
    store_prices(640.0)
    @provider.expects(:fetch_security_prices).returns(provider_success_response(provider_prices(25.0)))

    assert_difference -> { DebugLogEntry.where(provider_key: "schwab", category: "security_price_fetch").count }, 1 do
      assert_not identity.verified?
    end
  end

  test "not verified without recent prices to compare against" do
    @provider.expects(:fetch_security_prices).never

    assert_not identity.verified?
  end

  test "ignores carried-forward prices as references" do
    @dates.each { |date| @security.prices.create!(date: date, price: 640.0, currency: "USD", carried_forward: true) }
    @provider.expects(:fetch_security_prices).never

    assert_not identity.verified?
  end

  test "not verified when the provider has no closes on the reference days" do
    store_prices(640.0)
    @provider.expects(:fetch_security_prices).returns(provider_success_response([]))

    assert_not identity.verified?
  end

  test "a failed request is not cached against the security" do
    store_prices(640.0)
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    @provider.expects(:fetch_security_prices).twice
      .returns(provider_error_response(Provider::Schwab::RateLimitError.new("busy")))
      .then.returns(provider_success_response(provider_prices(641.0)))

    assert_not identity.verified?
    assert identity.verified?
  end

  test "caches the result per security and provider" do
    store_prices(640.0)
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    @provider.expects(:fetch_security_prices).once.returns(provider_success_response(provider_prices(25.0)))

    assert_not identity.verified?
    assert_not identity.verified?
  end

  private
    def identity
      Security::ProviderIdentity.new(@security, @provider, provider_key: "schwab")
    end

    def store_prices(close)
      @dates.each { |date| @security.prices.create!(date: date, price: close, currency: "USD") }
    end

    def provider_prices(close)
      @dates.map do |date|
        Provider::SecurityConcept::Price.new(symbol: "FB", date: date, price: close, currency: "USD", exchange_operating_mic: "XNAS")
      end
    end
end
