require "test_helper"

class Security::ProviderIdentityTest < ActiveSupport::TestCase
  include ProviderTestHelper

  setup do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    @security = Security.create!(ticker: "FB", name: "Meta Platforms", exchange_operating_mic: "XNAS", country_code: "US", price_provider: "yahoo_finance")
    @provider = mock("schwab")
    @dates = [ 3.days.ago.to_date, 2.days.ago.to_date, 1.day.ago.to_date ]
  end

  # ================================
  #     Securities with a CUSIP
  # ================================

  test "verified when the provider lists the stored CUSIP for the ticker" do
    @security.update!(cusip: "30303M102")
    @provider.expects(:fetch_security_cusip).returns(provider_success_response("30303M102"))
    @provider.expects(:fetch_security_prices).never

    assert identity.verified?
  end

  test "not verified when the ticker now belongs to another instrument, whatever the prices" do
    @security.update!(cusip: "30303M102")
    store_prices(640.0)
    @provider.expects(:fetch_security_cusip).returns(provider_success_response("74349Y613"))
    @provider.expects(:fetch_security_prices).never

    assert_difference -> { DebugLogEntry.where(provider_key: "schwab", category: "security_price_fetch").count }, 1 do
      assert_not identity.verified?
    end
    assert_equal "74349Y613", DebugLogEntry.order(:created_at).last.metadata["provider_cusip"]
  end

  test "a CUSIP lookup that fails is retried after a backoff" do
    @security.update!(cusip: "30303M102")
    @provider.expects(:fetch_security_cusip).twice
      .returns(provider_error_response(Provider::Schwab::RateLimitError.new("busy")))
      .then.returns(provider_success_response("30303M102"))

    assert_not identity.verified?
    assert_not identity.verified?, "backing off"

    travel Security::ProviderIdentity::RETRY_AFTER + 1.second do
      assert identity.verified?
    end
  end

  # ================================
  #   Securities without a CUSIP
  # ================================

  test "verified by matching closes, then stores the provider's CUSIP" do
    store_prices(640.0)
    @provider.expects(:fetch_security_prices).returns(provider_success_response(provider_prices(648.0)))
    @provider.expects(:fetch_security_cusip).returns(provider_success_response("30303M102"))

    assert identity.verified?
    assert_equal "30303M102", @security.reload.cusip
  end

  test "not verified when the ticker's closes belong to a different security" do
    store_prices(640.0)
    @provider.expects(:fetch_security_prices).returns(provider_success_response(provider_prices(25.0)))
    @provider.expects(:fetch_security_cusip).never

    assert_difference -> { DebugLogEntry.where(provider_key: "schwab", category: "security_price_fetch").count }, 1 do
      assert_not identity.verified?
    end
    assert_nil @security.reload.cusip
  end

  test "without stored prices the check is inconclusive and runs again once prices arrive" do
    @provider.expects(:fetch_security_prices).once.returns(provider_success_response(provider_prices(641.0)))
    @provider.expects(:fetch_security_cusip).returns(provider_success_response("30303M102"))

    assert_no_difference -> { DebugLogEntry.count } do
      assert_not identity.verified?
    end

    store_prices(640.0)
    travel Security::ProviderIdentity::RETRY_AFTER + 1.second do
      assert identity.verified?
    end
  end

  test "ignores carried-forward prices as references" do
    @dates.each { |date| @security.prices.create!(date: date, price: 640.0, currency: "USD", carried_forward: true) }
    @provider.expects(:fetch_security_prices).never

    assert_not identity.verified?
  end

  test "no closes on the reference days is inconclusive, not a mismatch" do
    store_prices(640.0)
    @provider.expects(:fetch_security_prices).returns(provider_success_response([]))

    assert_no_difference -> { DebugLogEntry.count } do
      assert_not identity.verified?
    end
  end

  test "caches a decided result per security and provider" do
    store_prices(640.0)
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
