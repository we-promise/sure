require "test_helper"

class Zakah::PriceHistoryImportJobTest < ActiveJob::TestCase
  setup do
    @family = families(:dylan_family)
    @currency = @family.primary_currency_code
    @from = Date.new(2025, 11, 29)
    @to = Date.new(2026, 12, 4)
  end

  test "imports each pair into the family currency over the range" do
    %w[XAU XAG EUR].each do |code|
      ExchangeRate.expects(:import_provider_rates)
        .with(from: code, to: @currency, start_date: @from, end_date: @to).once.returns(1)
    end

    Zakah::PriceHistoryImportJob.perform_now(@family, %w[XAU XAG EUR], @from, @to)
  end

  test "a failing pair is logged and the others still import" do
    ExchangeRate.expects(:import_provider_rates).with(has_entry(from: "XAU")).raises(Faraday::TimeoutError, "timed out")
    ExchangeRate.expects(:import_provider_rates).with(has_entry(from: "XAG")).returns(1)

    assert_difference("DebugLogEntry.count", 1) do
      Zakah::PriceHistoryImportJob.perform_now(@family, %w[XAU XAG], @from, @to)
    end
    entry = DebugLogEntry.order(:created_at).last
    assert_equal @family, entry.family
    assert_equal "zakah_price_history", entry.source
    assert_equal "XAU/#{@currency}", entry.metadata["pair"]
  end

  test "clears the page's pending marker when it ends" do
    store = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(store)
    store.write("pending", true)
    ExchangeRate.stubs(:import_provider_rates).returns(0)

    Zakah::PriceHistoryImportJob.perform_now(@family, %w[XAU], @from, @to, "pending")

    assert_not store.exist?("pending")
  end
end
