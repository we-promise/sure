require "test_helper"

class Zakah::PriceHistoryImportJobTest < ActiveJob::TestCase
  setup do
    @family = families(:dylan_family)
    @currency = @family.primary_currency_code
    @from = Date.new(2025, 11, 29)
    @to = Date.new(2026, 12, 4)
    @token = "claimed"
    @cache = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(@cache)
  end

  test "imports each pair into its target currency over its own window" do
    old_date = Date.new(1900, 1, 1)
    imports = [ request("XAU"), request("GBP", "EUR", start_date: old_date - 5, end_date: old_date) ]
    imports.each do |item|
      ExchangeRate.expects(:import_provider_rates)
        .with(**item.except(:pending_key)).once.returns(1)
    end

    Zakah::PriceHistoryImportJob.perform_now(@family, imports, @token)
  end

  test "a failing pair is logged and the others still import" do
    ExchangeRate.expects(:import_provider_rates).with(has_entry(from: "XAU")).raises(Faraday::TimeoutError, "timed out")
    ExchangeRate.expects(:import_provider_rates).with(has_entry(from: "XAG")).returns(1)

    assert_difference("DebugLogEntry.count", 1) do
      Zakah::PriceHistoryImportJob.perform_now(@family, [ request("XAU"), request("XAG") ], @token)
    end
    entry = DebugLogEntry.order(:created_at).last
    assert_equal @family, entry.family
    assert_equal "zakah_price_history", entry.source
    assert_equal "XAU/#{@currency}", entry.metadata["pair"]
  end

  test "clears only the pending markers it still owns" do
    imports = [ request("XAU"), request("XAG") ]
    @cache.write(imports.first.fetch(:pending_key), @token)
    @cache.write(imports.last.fetch(:pending_key), "new claim")
    ExchangeRate.stubs(:import_provider_rates).returns(0)

    Zakah::PriceHistoryImportJob.perform_now(@family, imports, @token)

    assert_not @cache.exist?(imports.first.fetch(:pending_key))
    assert_equal "new claim", @cache.read(imports.last.fetch(:pending_key))
  end

  private
    def request(from, to = @currency, start_date: @from, end_date: @to)
      { from: from, to: to, start_date: start_date, end_date: end_date, pending_key: "pending:#{from}/#{to}" }
    end
end
