# frozen_string_literal: true

require "test_helper"

class Provider::DefiLlamaTest < ActiveSupport::TestCase
  COIN = "ethereum:0xabc"
  URL = %r{\Ahttps://coins\.llama\.fi/chart/ethereum(:|%3A)0xabc}

  test "returns one USD price per day, keyed by UTC date" do
    stub_request(:get, URL).with(query: hash_including("period" => "1d", "span" => "2")).to_return(
      status: 200,
      headers: { "Content-Type" => "application/json" },
      body: { coins: { COIN => { confidence: 0.99, prices: [
        { timestamp: Time.utc(2026, 7, 15, 12, 3).to_i, price: 3011.99 },
        { timestamp: Time.utc(2026, 7, 16, 11, 58).to_i, price: 3135.31 }
      ] } } }.to_json
    )

    prices = fetch(Date.new(2026, 7, 15), Date.new(2026, 7, 16))

    assert_equal({ Date.new(2026, 7, 15) => "3011.99".to_d, Date.new(2026, 7, 16) => "3135.31".to_d }, prices)
  end

  test "splits long ranges into requests the API accepts" do
    stub = stub_request(:get, URL).with(query: hash_including({})).to_return(
      status: 200, headers: { "Content-Type" => "application/json" }, body: { coins: {} }.to_json
    )

    assert_empty fetch(Date.new(2024, 1, 1), Date.new(2024, 1, 1) + 500)
    assert_requested stub, times: 2
  end

  test "ignores a price DefiLlama itself does not trust" do
    stub_request(:get, URL).with(query: hash_including({})).to_return(
      status: 200,
      headers: { "Content-Type" => "application/json" },
      body: { coins: { COIN => { confidence: 0.2, prices: [ { timestamp: Time.utc(2026, 7, 15, 12).to_i, price: 1 } ] } } }.to_json
    )

    assert_empty fetch(Date.new(2026, 7, 15), Date.new(2026, 7, 15))
  end

  test "reports an unavailable service as an error rather than an empty history" do
    stub_request(:get, URL).with(query: hash_including({})).to_return(status: 500)

    assert_raises(Provider::DefiLlama::ApiError) { fetch(Date.new(2026, 7, 15), Date.new(2026, 7, 15)) }
  end

  private
    def fetch(start_date, end_date)
      Provider::DefiLlama.new.daily_usd_prices(chain: "ethereum", contract: "0xABC", start_date: start_date, end_date: end_date)
    end
end
